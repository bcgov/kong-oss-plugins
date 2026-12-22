local pkey = require "resty.openssl.pkey"
local decode = require("ngx.base64").decode_base64url
local json = require "cjson"

describe("trust-sign ECDSA manifest tokens", function()
  local original_kong, original_sign
  before_each(function()
    original_kong, original_sign = _G.kong, package.loaded.sign
    package.loaded.sign = nil
  end)

  after_each(function()
    _G.kong, package.loaded.sign = original_kong, original_sign
  end)

  local function sign(key, alg, hash_alg)
    local pem = assert(key:to_PEM("private"))
    _G.kong = { cache = {
      get = function(_, name)
        if name:find("trust_sign_public_kid:", 1, true) then return "active" end
        return pem
      end,
    } }
    return require("sign").sign_jwt({
      keyset_name = "edge", private_key_location = "edge.pem",
      alg = alg, hash_alg = hash_alg,
    }, { message = "test" })
  end

  local function verify(key, alg, hash_alg, digest, size)
    local token = assert(sign(key, alg, hash_alg))
    local header, payload, raw = token:match("^([^.]+)%.([^.]+)%.([^.]+)$")
    local decoded = json.decode(decode(header))
    assert.equal(alg, decoded.alg)
    assert.equal("active", decoded.kid)
    local signature = decode(raw)
    assert.equal(size, #signature)
    local public = assert(pkey.new(key:to_PEM("public")))
    local input = header .. "." .. payload
    local opts = { ecdsa_use_raw = true }
    assert.is_true(public:verify(signature, input, digest, nil, opts))
    assert.is_falsy(public:verify(signature, input .. "x", digest, nil, opts))
  end

  -- [Verifies: trust-sign.jwt-token-format.header-alg-single-source-of-truth.es384]
  it("uses SHA-384 for ES384 even with an omitted or stale hash_alg", function()
    local key = assert(pkey.new({ type = "EC", curve = "secp384r1" }))
    verify(key, "ES384", nil, "sha384", 96)
    verify(key, "ES384", "sha384", "sha384", 96)
    verify(key, "ES384", "sha256", "sha384", 96)
  end)

  it("rejects incompatible ES384 keys", function()
    for _, params in ipairs({ { type = "EC", curve = "prime256v1" }, { type = "RSA", bits = 2048 } }) do
      local token, err = sign(assert(pkey.new(params)), "ES384")
      assert.is_nil(token)
      assert.matches("P%-384 signing key", err)
    end
  end)

  it("does not sign ES256 with the newly accepted sha384 digest", function()
    local key = assert(pkey.new({ type = "EC", curve = "prime256v1" }))
    local token, err = sign(key, "ES256", "sha384")
    assert.is_nil(token)
    assert.equal("sha384 requires ES384", err)
  end)

  it("preserves ES256 signing", function()
    verify(assert(pkey.new({ type = "EC", curve = "prime256v1" })), "ES256", "sha256", "sha256", 64)
  end)
end)
