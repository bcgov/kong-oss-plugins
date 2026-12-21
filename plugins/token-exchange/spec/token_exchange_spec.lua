local MODULE = "kong.plugins.token-exchange.token_exchange"
local ASSERTION_MODULE = "kong.plugins.token-exchange.client_assertion"
local HTTP_MODULE = "resty.http"
local META_MODULE = "kong.meta"

describe("token-exchange scopes and audiences", function()
  local original_kong
  local original_modules = {}
  local response
  local captured_request
  local warnings
  local exchange
  local assertion_endpoint
  local assertion_calls
  local authorization_header

  local function remember_module(name)
    original_modules[name] = {value = package.loaded[name]}
  end

  before_each(function()
    original_kong = _G.kong
    response = {
      status = 200,
      body = '{"access_token":"exchanged-token"}'
    }
    captured_request = nil
    assertion_calls = 0
    assertion_endpoint = nil
    warnings = {}
    authorization_header = "Bearer subject-token"

    for _, name in ipairs({MODULE, ASSERTION_MODULE, HTTP_MODULE, META_MODULE}) do
      remember_module(name)
    end
    package.loaded[MODULE] = nil
    package.loaded[ASSERTION_MODULE] = {
      create_client_assertion = function(_, endpoint)
        assertion_calls = assertion_calls + 1
        assertion_endpoint = endpoint
        return "client-assertion"
      end
    }
    package.loaded[HTTP_MODULE] = {
      new = function()
        return {
          set_timeout = function() end,
          request_uri = function(_, uri, options)
            captured_request = {uri = uri, options = options}
            return response
          end
        }
      end
    }
    package.loaded[META_MODULE] = {version = "test"}

    _G.kong = {
      ctx = {shared = {}},
      request = {
        get_header = function(name)
          assert.equals("Authorization", name)
          return authorization_header
        end
      },
      log = {
        err = function() end,
        warn = function(...)
          local values = {}
          for i = 1, select("#", ...) do
            values[i] = tostring(select(i, ...))
          end
          table.insert(warnings, table.concat(values))
        end
      }
    }

    exchange = assert(require(MODULE))
  end)

  after_each(function()
    _G.kong = original_kong
    for name, saved in pairs(original_modules) do
      package.loaded[name] = saved.value
    end
    original_modules = {}
  end)

  local function config()
    return {
      client_id = "sdx-client",
      client_assertion_type = "ignored",
      token_endpoint = "https://tokens.example.test/exchange",
      scopes = {"configured.scope.must.not.be.used"},
      audience = "configured-provider"
    }
  end

  local function mapped_config()
    local conf = config()
    conf.token_endpoint = nil
    conf.token_endpoints = {
      {issuer = "https://dev.loginproxy.gov.bc.ca/auth/realms/standard", token_endpoint = "https://dev.loginproxy.gov.bc.ca/auth/realms/standard/protocol/openid-connect/token"},
      {issuer = "https://test.loginproxy.gov.bc.ca/auth/realms/standard", token_endpoint = "https://test.loginproxy.gov.bc.ca/auth/realms/standard/protocol/openid-connect/token"},
    }
    return conf
  end

  it("uses one request-local endpoint for assertion and HTTP across alternating issuers", function()
    local conf = mapped_config()
    for _, index in ipairs({1, 2, 1, 2}) do
      local entry = conf.token_endpoints[index]
      _G.kong.ctx.shared.jwt_keycloak_token = {claims = {iss = entry.issuer}}
      local token, err = exchange.do_token_exchange(conf, {"openid"})
      assert.is_nil(err)
      assert.equals("exchanged-token", token.access_token)
      assert.equals(entry.token_endpoint, captured_request.uri)
      assert.equals(entry.token_endpoint, assertion_endpoint)
      assert.is_nil(conf.token_endpoint)
    end
  end)

  it("fails before assertion or HTTP for absent, malformed, or nonexact verified issuers", function()
    local conf = mapped_config()
    local contexts = {
      false, {}, {claims = false}, {claims = {}}, {claims = {iss = false}},
      {claims = {iss = {conf.token_endpoints[1].issuer}}},
      {claims = {iss = ""}}, {claims = {iss = "not-a-url"}},
      {claims = {iss = "https://unknown.example"}},
      {claims = {iss = conf.token_endpoints[1].issuer .. "/"}},
      {claims = {iss = " " .. conf.token_endpoints[1].issuer}},
      {claims = {iss = "https://DEV.loginproxy.gov.bc.ca/auth/realms/standard"}},
    }
    for _, context in ipairs(contexts) do
      _G.kong.ctx.shared.jwt_keycloak_token = context
      local token, err, status = exchange.do_token_exchange(conf, {"openid"})
      assert.is_nil(token)
      assert.same({code = "E6"}, err)
      assert.equals(401, status)
      assert.is_nil(captured_request)
      assert.equals(0, assertion_calls)
    end
  end)

  it("does not fall back when mapping configuration is invalid or ambiguous", function()
    local conf = mapped_config()
    conf.token_endpoint = "https://legacy.example/token"
    _G.kong.ctx.shared.jwt_keycloak_token = {claims = {iss = conf.token_endpoints[1].issuer}}
    for _, endpoints in ipairs({conf.token_endpoints, {}}) do
      conf.token_endpoints = endpoints
      local token, err, status = exchange.do_token_exchange(conf)
      assert.is_nil(token)
      assert.same({code = "E6"}, err)
      assert.equals(500, status)
      assert.is_nil(captured_request)
      assert.equals(0, assertion_calls)
      conf.token_endpoint = nil
    end
  end)

  it("preserves the legacy endpoint without requiring verified issuer context", function()
    local conf = config()
    conf.token_endpoints = ngx.null
    local token, err = exchange.do_token_exchange(conf)
    assert.is_nil(err)
    assert.equals("exchanged-token", token.access_token)
    assert.equals(conf.token_endpoint, captured_request.uri)
    assert.equals(conf.token_endpoint, assertion_endpoint)
  end)

  it("parses and deduplicates scopes through the shared helper", function()
    assert.same(
      {"openid", "records.read", "records.write"},
      exchange.unique_scopes("  openid records.read records.write records.read  ")
    )
    assert.same({}, exchange.unique_scopes("   "))
    assert.is_nil(exchange.unique_scopes(nil))
  end)

  it("rejects a missing or non-bearer Authorization header without calling the endpoint", function()
    for _, authorization in ipairs({false, "Basic credentials", "bearer lowercase"}) do
      authorization_header = authorization == false and nil or authorization
      captured_request = nil

      local token, err, status = exchange.do_token_exchange(config(), {"openid"})

      assert.is_nil(token)
      assert.same({code = "E5"}, err)
      assert.equals(401, status)
      assert.is_nil(captured_request)
    end
  end)

  -- [Verifies: token-exchange.scope-transfer.exchange-request]
  it("sends scopes supplied from the verified subject token", function()
    local token, err = exchange.do_token_exchange(
      config(),
      {"openid", "records.read", "records.write"}
    )

    assert.is_nil(err)
    assert.equals("exchanged-token", token.access_token)
    assert.matches("scope=openid%+records%.read%+records%.write", captured_request.options.body)
    assert.is_nil(captured_request.options.body:find("configured.scope", 1, true))
  end)

  -- [Verifies: token-exchange.audience-transfer.repeated-parameters]
  -- [Verifies: token-exchange.audience-transfer.exchange-client-retained]
  it("sends each normalized audience as a repeated form parameter", function()
    local token, err = exchange.do_token_exchange(
      config(),
      {"openid"},
      {"configured-provider", "sdx-client", "optional-provider"}
    )

    assert.is_nil(err)
    assert.equals("exchanged-token", token.access_token)
    assert.matches("audience=configured%-provider", captured_request.options.body)
    assert.matches("audience=sdx%-client", captured_request.options.body)
    assert.matches("audience=optional%-provider", captured_request.options.body)
  end)

  -- [Verifies: token-exchange.audience-transfer.configured-fallback]
  it("uses the configured audience when normalized audiences are not supplied", function()
    local token, err = exchange.do_token_exchange(config(), {"openid"})

    assert.is_nil(err)
    assert.equals("exchanged-token", token.access_token)
    assert.matches("audience=configured%-provider", captured_request.options.body)
  end)

  -- [Verifies: token-exchange.scope-transfer.omitted-response-scope]
  it("accepts an omitted response scope as identical to the request", function()
    local token, err = exchange.do_token_exchange(config(), {"openid", "records.read"})

    assert.is_nil(err)
    assert.equals("exchanged-token", token.access_token)
    assert.same({}, warnings)
  end)

  -- [Verifies: token-exchange.scope-transfer.response-scope-order]
  it("does not warn when the declared granted scope set only changes order", function()
    response.body = '{"access_token":"exchanged-token","scope":"records.read openid"}'

    local token, err = exchange.do_token_exchange(config(), {"openid", "records.read"})

    assert.is_nil(err)
    assert.equals("exchanged-token", token.access_token)
    assert.same({}, warnings)
  end)

  -- [Verifies: token-exchange.scope-transfer.response-scope-mismatch]
  it("warns and continues when declared granted scopes differ", function()
    response.body = '{"access_token":"exchanged-token","scope":"openid provider.default"}'

    local token, err = exchange.do_token_exchange(config(), {"openid", "records.read"})

    assert.is_nil(err)
    assert.equals("exchanged-token", token.access_token)
    assert.equals(1, #warnings)
    assert.is_truthy(warnings[1]:find("granted scopes differ", 1, true))
    assert.is_truthy(warnings[1]:find("records.read", 1, true))
    assert.is_truthy(warnings[1]:find("provider.default", 1, true))
  end)
end)
