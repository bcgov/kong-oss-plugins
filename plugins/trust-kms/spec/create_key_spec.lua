local json = require "cjson"
local pkey = require "resty.openssl.pkey"
local csr = require "resty.openssl.x509.csr"

describe("trust-kms organization key creation", function()
  local original_kong, modules, signing_key, original_getenv
  local function replace(name, value)
    modules[name] = { original = package.loaded[name] }
    package.loaded[name] = value
  end

  before_each(function()
    original_kong, modules = _G.kong, {}
    _G.kong = {
      log = { warn = function() end, err = function() end },
      request = { get_raw_body = function()
        return json.encode({
          country = "CA", org_name = "Example", serial_number = "DEV/ORG/RG",
          common_name = "example", san = "example.rg.dev.servers.sdx",
          requester_name = "Test", requester_email = "test@example.com",
        })
      end },
    }
    replace("kong.plugins.trust-sign.digest", {})
    replace("kong.plugins.trust-sign.sign", { get_kong_key = function(_, location)
      assert.equal("/mounted/edge.key", location)
      return signing_key:to_PEM("private")
    end })
    replace("kong.plugins.trust-sign.signature_base", {})
    replace("kong.plugins.plugin-log.log", { exit_with_reason = function(_, status, body)
      assert.equal(200, status, body.message)
      return body
    end })
    original_getenv = os.getenv
    os.getenv = function(name)
      if name == "KONG_SIGNING_CERT_KEY" then return "/mounted/edge.key" end
      return original_getenv(name)
    end
    replace("kong.plugins.trust-kms.backends.local", assert(loadfile("src/backends/local.lua"))())
    replace("kong.plugins.trust-kms.backends.aws", {})
    replace("kong.plugins.trust-kms.csr", assert(loadfile("src/csr.lua"))())
  end)

  after_each(function()
    os.getenv = original_getenv
    _G.kong = original_kong
    for name, saved in pairs(modules) do package.loaded[name] = saved.original end
  end)

  local function issue(curve, bits)
    local handler = assert(loadfile("src/handler.lua"))()
    local response = handler:access({
      operation = "create_key", backend = "local", signature_algorithm = "ECDSA_SHA_512",
    })
    local request = assert(csr.new(response.csr, "PEM"))
    local public = assert(request:get_pubkey())
    assert.is_true(request:verify(public))
    assert.equal("ecdsa-with-SHA" .. bits, request:get_signature_name())
    assert.equal("ECDSA_SHA_" .. bits, response.signing_algorithm)
    assert.equal(signing_key:to_PEM("public"), response.pub_key)
    assert.equal(response.pub_key, public:to_PEM("public"))
    local jwk = json.decode(response.jwk)
    assert.equal(curve, jwk.crv)
    assert.is_nil(jwk.d)
    assert.equal(response.pub_key, assert(pkey.new(response.jwk, {format = "JWK"})):to_PEM("public"))
  end

  it("uses the mounted P-384 key for local organization registration", function()
    signing_key = assert(pkey.new({type = "EC", curve = "secp384r1"}))
    issue("P-384", "384")
  end)

  it("keeps existing P-256 registrations usable until rotation", function()
    signing_key = assert(pkey.new({type = "EC", curve = "prime256v1"}))
    issue("P-256", "256")
  end)
end)
